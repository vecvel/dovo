// OWNER: NAT-09
//
// The classic QuickTime codecs (docs/v1.2/player/NATIVE_ENGINE.md, "Classic, pro and game video"):
//
// - **Animation** ('rle '): rows of skip / literal / run codes over pixels (1, 2, 4, 8 bit palette or
//   gray, 15-bit, 24-bit and 32-bit ARGB); a header can limit the change to a band of rows, and an
//   empty frame repeats the last one.
// - **Graphics** ('smc '): 4×4 blocks of an 8-bit palette picture: skips, repeats of the previous
//   block or pair, one colour, and 2-, 4- and 8-colour blocks whose colour sets are cached in
//   256-entry rings, or 16 literal colours.
// - **Video** ('rpza'): 4×4 blocks of 15-bit RGB: skips, one colour, four colours interpolated from
//   two, or 16 literal colours.

import Foundation

final class AnimationRleCodec: FrameCodec {
  private let width: Int
  private let height: Int
  /// Bits per pixel (1, 2, 4, 8, 16, 24, 32); gray modes are 1–8 with a gray palette.
  private let bits: Int
  /// Rows are wider than the picture: a code may write a whole pixel group past the edge.
  private let stride: Int
  private var indices: [UInt8] = []
  private var words: [UInt16] = []
  private var colours: [UInt32] = []
  private let palette: [UInt32]

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    let depth = config.bitCount == 0 ? 24 : config.bitCount
    bits = depth > 32 ? depth - 32 : depth
    guard width > 0, height > 0, width <= 16384, height <= 16384, [1, 2, 4, 8, 16, 24, 32].contains(bits) else { return nil }
    stride = (width + 31) & ~15
    switch bits {
    case 16: words = [UInt16](repeating: 0, count: stride * height)
    case 24, 32: colours = [UInt32](repeating: 0xFF00_0000, count: stride * height)
    default: indices = [UInt8](repeating: 0, count: stride * height)
    }
    var table = config.palette ?? QuickTimeImageDescription.defaultPalette(min(bits, 8))
    if table.count < 256 { table += [UInt32](repeating: 0xFF00_0000, count: 256 - table.count) }
    palette = table
  }

  func resetCodec() {}

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    if packet.count >= 8 {
      var c = ByteCursor(packet)
      c.skip(4)
      let header = c.u16be()
      var first = 0, lines = height
      var changed = true
      if header & 8 != 0 {
        if packet.count < 14 {
          changed = false
        } else {
          first = c.u16be()
          c.skip(2)
          lines = c.u16be()
          c.skip(2)
          if lines > height - first { changed = false }
        }
      }
      if changed {
        switch bits {
        case 1: decodeOneBit(&c, first, lines)
        case 2, 4: decodeSmall(&c, first, lines)
        default: decodeWide(&c, first, lines)
        }
      }
    }
    return output()
  }

  private func output() -> DecodedFrame {
    switch bits {
    case 16:
      var f = DecodedFrame(layout: .rgb15, width: width, height: height)
      f.planes16 = [crop(words)]
      return f
    case 24, 32:
      var f = DecodedFrame(layout: .argb, width: width, height: height, hasAlpha: bits == 32)
      f.packed = crop(colours)
      return f
    default:
      var f = DecodedFrame(layout: .argb, width: width, height: height)
      f.packed = [UInt32](repeating: 0, count: width * height)
      for y in 0..<height { for x in 0..<width { f.packed[y * width + x] = palette[Int(indices[y * stride + x])] } }
      return f
    }
  }

  private func crop<T>(_ plane: [T]) -> [T] {
    if stride == width { return plane }
    var out: [T] = []
    out.reserveCapacity(width * height)
    for y in 0..<height { out.append(contentsOf: plane[(y * stride)..<(y * stride + width)]) }
    return out
  }

  private var limit: Int { stride * height }

  /// One-bit pictures: each skip byte with its top bit set starts the next row.
  private func decodeOneBit(_ c: inout ByteCursor, _ first: Int, _ lines: Int) {
    var row = (first - 1) * stride, p = row
    var left = lines + 1
    while left > 0, !c.atEnd {
      let skip = c.u8()
      let code = Int(Int8(truncatingIfNeeded: c.u8()))
      if code == 0 { break }
      if skip & 0x80 != 0 {
        left -= 1
        row += stride
        p = row + 16 * (skip & 0x7F)
      } else {
        p += 16 * skip
      }
      guard p >= 0 else { return }
      if code == -1 { continue }
      if code < 0 {
        let a = c.u8(), b = c.u8()
        guard p + -code * 16 <= limit else { return }
        for _ in 0..<(-code) {
          for k in 0..<8 { indices[p + k] = UInt8(a >> (7 - k) & 1) }
          for k in 0..<8 { indices[p + 8 + k] = UInt8(b >> (7 - k) & 1) }
          p += 16
        }
      } else {
        guard p + code * 16 <= limit else { return }
        for _ in 0..<(code * 2) {
          let v = c.u8()
          for k in 0..<8 { indices[p + k] = UInt8(v >> (7 - k) & 1) }
          p += 8
        }
      }
    }
  }

  /// Two- and four-bit pictures: codes move whole bytes (16 or 8 pixels per four bytes).
  private func decodeSmall(_ c: inout ByteCursor, _ first: Int, _ lines: Int) {
    let perGroup = bits == 4 ? 8 : 16, perByte = 8 / bits, mask = (1 << bits) - 1
    var row = first * stride
    for _ in 0..<lines {
      var p = row + perGroup * (c.u8() - 1)
      guard p >= 0 else { return }
      while true {
        let code = Int(Int8(truncatingIfNeeded: c.u8()))
        if code == -1 || c.atEnd { break }
        if code == 0 {
          p += perGroup * (c.u8() - 1)
          guard p >= 0 else { return }
        } else if code < 0 {
          var group = [UInt8](repeating: 0, count: perGroup)
          for byte in 0..<4 {
            let v = c.u8()
            for k in 0..<perByte { group[byte * perByte + k] = UInt8(v >> (8 - bits * (k + 1)) & mask) }
          }
          guard p + -code * perGroup <= limit else { return }
          for _ in 0..<(-code) {
            for k in 0..<perGroup { indices[p + k] = group[k] }
            p += perGroup
          }
        } else {
          guard p + code * 4 * perByte <= limit else { return }
          for _ in 0..<(code * 4) {
            let v = c.u8()
            for k in 0..<perByte { indices[p + k] = UInt8(v >> (8 - bits * (k + 1)) & mask) }
            p += perByte
          }
        }
      }
      row += stride
    }
  }

  /// 8-bit (in groups of four), 15-, 24- and 32-bit pictures (one pixel per unit).
  private func decodeWide(_ c: inout ByteCursor, _ first: Int, _ lines: Int) {
    let unit = bits == 8 ? 4 : 1
    var row = first * stride
    @inline(__always) func read(_ c: inout ByteCursor) -> UInt32 {
      switch bits {
      case 16: return UInt32(c.u16be())
      case 24: return 0xFF00_0000 | UInt32(c.u24be())
      default: return UInt32(truncatingIfNeeded: c.u32be())
      }
    }
    @inline(__always) func put(_ p: Int, _ v: UInt32) {
      if bits == 16 { words[p] = UInt16(v & 0x7FFF) } else { colours[p] = v }
    }
    for _ in 0..<lines {
      var p = row + unit * (c.u8() - 1)
      guard p >= 0 else { return }
      while true {
        let code = Int(Int8(truncatingIfNeeded: c.u8()))
        if code == -1 || c.atEnd { break }
        if code == 0 {
          p += unit * (c.u8() - 1)
          guard p >= 0 else { return }
        } else if code < 0 {
          let n = -code
          guard p + n * unit <= limit else { return }
          if bits == 8 {
            let a = UInt8(c.u8()), b = UInt8(c.u8()), d = UInt8(c.u8()), e = UInt8(c.u8())
            for _ in 0..<n {
              indices[p] = a; indices[p + 1] = b; indices[p + 2] = d; indices[p + 3] = e
              p += 4
            }
          } else {
            let v = read(&c)
            for _ in 0..<n {
              put(p, v)
              p += 1
            }
          }
        } else {
          guard p + code * unit <= limit else { return }
          if bits == 8 {
            for _ in 0..<(code * 4) {
              indices[p] = UInt8(c.u8())
              p += 1
            }
          } else {
            for _ in 0..<code {
              put(p, read(&c))
              p += 1
            }
          }
        }
      }
      row += stride
    }
  }
}

final class GraphicsSmcCodec: FrameCodec {
  private let width: Int
  private let height: Int
  private let stride: Int
  private let rows: Int
  private var picture: [UInt8]
  private let palette: [UInt32]
  private var pairs = [UInt8](repeating: 0, count: 256 * 2)
  private var quads = [UInt8](repeating: 0, count: 256 * 4)
  private var octets = [UInt8](repeating: 0, count: 256 * 8)

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
    stride = (width + 3) & ~3
    rows = (height + 3) & ~3
    picture = [UInt8](repeating: 0, count: stride * rows)
    var table = config.palette ?? QuickTimeImageDescription.defaultPalette(8)
    if table.count < 256 { table += [UInt32](repeating: 0xFF00_0000, count: 256 - table.count) }
    palette = table
  }

  func resetCodec() {}

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    var c = ByteCursor(packet)
    c.skip(4)
    let blocksWide = stride / 4
    var total = blocksWide * (rows / 4)
    var block = 0
    var pairNext = 0, quadNext = 0, octetNext = 0
    /// The picture offset of block [n] (row-major over 4×4 blocks).
    func origin(_ n: Int) -> Int { (n / blocksWide) * 4 * stride + (n % blocksWide) * 4 }
    func copy(from src: Int, to dst: Int) {
      for y in 0..<4 { for x in 0..<4 { picture[dst + y * stride + x] = picture[src + y * stride + x] } }
    }
    func fill(_ dst: Int, _ pixel: (Int, Int) -> UInt8) {
      for y in 0..<4 { for x in 0..<4 { picture[dst + y * stride + x] = pixel(x, y) } }
    }
    decode: while total > 0, !c.atEnd {
      let op = c.u8()
      // Skips, repeats and one-colour runs take a count byte when bit 4 is set; colour blocks use
      // bit 4 to pick a cached colour set instead.
      let count = op < 0x80 && op & 0x10 != 0 ? 1 + c.u8() : 1 + (op & 0x0F)
      let n = min(count, total)
      switch op & 0xF0 {
      case 0x00, 0x10:
        break
      case 0x20, 0x30:
        guard block >= 1 else { break decode }
        let previous = origin(block - 1)
        for k in 0..<n { copy(from: previous, to: origin(block + k)) }
      case 0x40, 0x50:
        guard block >= 2 else { break decode }
        let a = origin(block - 2), b = origin(block - 1)
        let m = min(count * 2, total)
        for k in 0..<m { copy(from: k & 1 == 0 ? a : b, to: origin(block + k)) }
        block += m
        total -= m
        continue decode
      case 0x60, 0x70:
        let v = UInt8(c.u8())
        for k in 0..<n { fill(origin(block + k)) { _, _ in v } }
      case 0x80, 0x90:
        let base: Int
        if op & 0xF0 == 0x80 {
          base = pairNext * 2
          pairs[base] = UInt8(c.u8())
          pairs[base + 1] = UInt8(c.u8())
          pairNext = (pairNext + 1) & 255
        } else {
          base = c.u8() * 2
        }
        for k in 0..<n {
          let flags = c.u16be()
          fill(origin(block + k)) { x, y in self.pairs[base + (flags >> (15 - y * 4 - x) & 1)] }
        }
      case 0xA0, 0xB0:
        let base: Int
        if op & 0xF0 == 0xA0 {
          base = quadNext * 4
          for i in 0..<4 { quads[base + i] = UInt8(c.u8()) }
          quadNext = (quadNext + 1) & 255
        } else {
          base = c.u8() * 4
        }
        for k in 0..<n {
          let flags = c.u32be()
          fill(origin(block + k)) { x, y in self.quads[base + (flags >> (30 - 2 * (y * 4 + x)) & 3)] }
        }
      case 0xC0, 0xD0:
        let base: Int
        if op & 0xF0 == 0xC0 {
          base = octetNext * 8
          for i in 0..<8 { octets[base + i] = UInt8(c.u8()) }
          octetNext = (octetNext + 1) & 255
        } else {
          base = c.u8() * 8
        }
        for k in 0..<n {
          // 48 bits of 3-bit indices: the top half's two rows lead each 16-bit word, the low
          // nibbles of the three words hold the bottom half's third row.
          let w1 = c.u16be(), w2 = c.u16be(), w3 = c.u16be()
          let top = (w1 & 0xFFF0) << 8 | w2 >> 4
          let bottom = (w3 & 0xFFF0) << 8 | (w1 & 15) << 8 | (w2 & 15) << 4 | (w3 & 15)
          fill(origin(block + k)) { x, y in
            let word = y < 2 ? top : bottom
            return self.octets[base + (word >> (21 - 3 * ((y & 1) * 4 + x)) & 7)]
          }
        }
      default:
        for k in 0..<n {
          let dst = origin(block + k)
          for y in 0..<4 { for x in 0..<4 { picture[dst + y * stride + x] = UInt8(c.u8()) } }
        }
      }
      block += n
      total -= n
    }
    var f = DecodedFrame(layout: .argb, width: width, height: height)
    f.packed = [UInt32](repeating: 0, count: width * height)
    for y in 0..<height { for x in 0..<width { f.packed[y * width + x] = palette[Int(picture[y * stride + x])] } }
    return f
  }
}

final class RoadPizzaCodec: FrameCodec {
  private let width: Int
  private let height: Int
  private let stride: Int
  private var picture: [UInt16]

  init?(_ config: ClassicVideoConfig) {
    width = config.width
    height = config.height
    guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
    stride = (width + 3) & ~3
    picture = [UInt16](repeating: 0, count: stride * ((height + 3) & ~3))
  }

  func resetCodec() {}

  func decodeFrame(_ packet: Data, keyframe: Bool) -> DecodedFrame? {
    var c = ByteCursor(packet)
    c.skip(4)
    let blocksWide = stride / 4
    var total = blocksWide * ((height + 3) / 4)
    guard total / 32 <= c.left else { return nil }
    var block = 0
    var colourA = 0
    func origin(_ n: Int) -> Int { (n / blocksWide) * 4 * stride + (n % blocksWide) * 4 }
    while !c.atEnd, total > 0 {
      var op = c.u8()
      var n = (op & 0x1F) + 1
      if op & 0x80 == 0 {
        // A colour, not an opcode: 16 literal colours follow, or (when the next byte has its top
        // bit set) one four-colour block from this colour and the next.
        colourA = op << 8 | c.u8()
        op = 0
        if c.position < c.count, c.bytes[c.position] & 0x80 != 0 {
          op = 0x20
          n = 1
        }
      }
      n = min(n, total)
      switch op & 0xE0 {
      case 0x80:
        break
      case 0xA0:
        let v = UInt16(c.u16be() & 0x7FFF)
        for k in 0..<n {
          let o = origin(block + k)
          for y in 0..<4 { for x in 0..<4 { picture[o + y * stride + x] = v } }
        }
      case 0xC0, 0x20:
        if op & 0xE0 == 0xC0 { colourA = c.u16be() }
        let colourB = c.u16be()
        var four = [UInt16](repeating: 0, count: 4)
        four[0] = UInt16(colourB & 0x7FFF)
        four[3] = UInt16(colourA & 0x7FFF)
        for shift in [10, 5, 0] {
          let a = colourA >> shift & 31, b = colourB >> shift & 31
          four[1] |= UInt16((11 * a + 21 * b) >> 5) << UInt16(shift)
          four[2] |= UInt16((21 * a + 11 * b) >> 5) << UInt16(shift)
        }
        guard c.left >= n * 4 else { return output() }
        for k in 0..<n {
          let o = origin(block + k)
          for y in 0..<4 {
            let bits = c.u8()
            for x in 0..<4 { picture[o + y * stride + x] = four[bits >> (6 - 2 * x) & 3] }
          }
        }
      case 0x00:
        // One block, whatever the colour's low bits say.
        n = 1
        guard c.left >= 30 else { return output() }
        let o = origin(block)
        for y in 0..<4 {
          for x in 0..<4 {
            if x != 0 || y != 0 { colourA = c.u16be() }
            picture[o + y * stride + x] = UInt16(colourA & 0x7FFF)
          }
        }
      default:
        return output()
      }
      block += n
      total -= n
    }
    return output()
  }

  private func output() -> DecodedFrame {
    var f = DecodedFrame(layout: .rgb15, width: width, height: height)
    var plane = [UInt16](repeating: 0, count: width * height)
    for y in 0..<height { for x in 0..<width { plane[y * width + x] = picture[y * stride + x] } }
    f.planes16 = [plane]
    return f
  }
}
